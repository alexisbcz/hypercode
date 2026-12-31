// Ported from vscode/src/vs/workbench/api/browser/mainThreadFileSystem.ts (MIT)
// `vscode.workspace.fs`, and file systems of extensions. The latter show their files read-only: documents of the editor read a scheme that
// is not a disk through a content provider. See docs/gaps/wb_ext_host.md.
package wb_ext_host

import "core:fmt"
import "core:unicode/utf8"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private)
Files :: struct {
	watches:   map[int]base.Disposable, // by session
	providers: map[int]^Content_Source, // file systems of extensions, by handle
	sources:   map[int]^Content_Source, // content providers, by handle
	own:       map[string]int, // operations of extensions that run, by uri; owned keys
}

// A scheme whose documents an extension provides.
@(private)
Content_Source :: struct {
	s:            ^Service,
	handle:       int,
	scheme:       string, // owned; the registration borrows it
	is_provider:  bool, // of a file system
	registration: base.Disposable,
}

@(private)
files_init :: proc(s: ^Service) {
	f, h := &s.files, heap()
	f.watches.allocator, f.providers.allocator, f.sources.allocator, f.own.allocator = h, h, h, h
}

@(private)
files_destroy :: proc(s: ^Service) {
	files_disconnect(s)
	f := &s.files
	delete(f.watches)
	delete(f.providers)
	delete(f.sources)
	clear_keys(&f.own)
	delete(f.own)
}

@(private)
files_disconnect :: proc(s: ^Service) {
	f := &s.files
	for _, &w in f.watches do base.dispose(&w)
	clear(&f.watches)
	for _, c in f.providers do content_source_free(c)
	for _, c in f.sources do content_source_free(c)
	clear(&f.providers)
	clear(&f.sources)
}

@(private)
content_source_free :: proc(c: ^Content_Source) {
	base.dispose(&c.registration)
	wb.sh_drop(c.scheme)
	free(c, heap())
}

@(private)
content_source_create :: proc(s: ^Service, handle: int, scheme: string, is_provider: bool) -> ^Content_Source {
	c := wb.sh_new(Content_Source)
	c^ = {s = s, handle = handle, scheme = wb.sh_clone(scheme), is_provider = is_provider}
	c.registration = wb.text_files_register_content_provider(wb.editors_of(s.w).files, c.scheme, {c, provide_content})
	return c
}

@(private = "file")
provide_content :: proc(data: rawptr, _: ^wb.Workbench, resource: base.Uri) -> ^base.Promise(string16) {
	c := (^Content_Source)(data)
	s := c.s
	if s.rpc == nil do return base.promise_rejected(string16, base.cancellation_error())
	uri := x.rpc_json(x.js_uri(resource))
	p: ^base.Promise(x.Rpc_Value)
	if c.is_provider do p = x.rpc_call(s.rpc, .Ext_File_System, "$readFile", x.rpc_json(num(c.handle)), uri)
	else do p = x.rpc_call(s.rpc, .Ext_Document_Content_Providers, "$provideTextDocumentContent", x.rpc_json(num(c.handle)), uri)
	defer base.promise_release(p)
	out := base.promise_create(string16, proc(text: string16) {delete(text, heap())})
	_ = wb.sh_then(p, base.promise_retain(out), proc(data: rawptr, v: x.Rpc_Value, err: base.Error) {
		out := (^base.Promise(string16))(data)
		if err != nil {
			base.promise_reject(out, err)
			return
		}
		text := v.json.(string) or_else ""
		if v.kind == .Bytes {
			text = string(v.bytes)
			if !utf8.valid_string(text) {
				base.promise_reject(out, base.error_create("The file is not a text."))
				return
			}
		}
		base.promise_resolve(out, base.string_to_utf16(text, heap()))
	}, proc(data: rawptr) {base.promise_release((^base.Promise(string16))(data))})
	return out
}

@(private, rodata)
file_system_methods := [?]x.Method {
	{"$registerFileSystemProvider", register_provider},
	{"$unregisterProvider", proc(data: rawptr, call: ^x.Call) {
		_, c := delete_key(&(^Service)(data).files.providers, x.call_int(call, 0))
		if c != nil do content_source_free(c)
	}},
	{"$onFileSystemChange", proc(data: rawptr, call: ^x.Call) {
		files := wb.editors_of((^Service)(data).w).files
		for change in x.js_items(x.call_json(call, 1)) do if uri, ok := x.uri_of(x.js_get(change, "resource")); ok do wb.text_files_refresh_virtual(files, uri)
	}},
	{"$stat", stat},
	{"$readdir", readdir},
	{"$readFile", read_file},
	{"$writeFile", write_file},
	{"$rename", rename},
	{"$copy", copy_file},
	{"$mkdir", mkdir},
	{"$delete", delete_file},
	{"$ensureActivation", proc(data: rawptr, call: ^x.Call) {
		answer(call, activate((^Service)(data), fmt.tprintf("onFileSystem:%s", x.call_text(call, 0))))
	}},
}

// The bits of upstream's FileSystemProviderCapabilities.
@(private = "file")
capability_bits :: proc(c: platform.File_System_Capabilities) -> (bits: int) {
	if .File_Read_Write in c do bits |= 1 << 1
	if .File_Open_Read_Write_Close in c do bits |= 1 << 2
	if .File_Folder_Copy in c do bits |= 1 << 3
	if .Path_Case_Sensitive in c do bits |= 1 << 10
	if .Readonly in c do bits |= 1 << 11
	if .Trash in c do bits |= 1 << 12
	if .File_Write_Unlock in c do bits |= 1 << 13
	return
}

@(private)
file_system_connect :: proc(s: ^Service) {
	service := s.w.services.files
	send :: proc(s: ^Service, scheme: string, capabilities: base.Js_Value) {
		notify(s, .Ext_File_System_Info, "$acceptProviderInfos", x.js_uri({scheme = scheme, path = "/dummy"}), capabilities)
	}
	for entry in platform.file_service_list_capabilities(service, context.temp_allocator) do send(s, entry.scheme, num(capability_bits(entry.capabilities)))
	listen(s, &service.on_did_change_file_system_provider_registrations, proc(data: rawptr, e: platform.File_System_Provider_Registration_Event) {
		send((^Service)(data), e.scheme, num(capability_bits(e.provider.capabilities)) if e.added else NULL)
	})
	listen(s, &service.on_did_change_file_system_provider_capabilities, proc(data: rawptr, e: platform.File_System_Provider_Capabilities_Change_Event) {
		send((^Service)(data), e.scheme, num(capability_bits(e.provider.capabilities)))
	})
}

@(private = "file")
register_provider :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	handle, scheme := x.call_int(call, 0), x.call_text(call, 1)
	if platform.file_service_get_provider(s.w.services.files, scheme) != nil {
		x.call_error(call, fmt.tprintf("A filesystem provider for the scheme '%s' is already registered.", scheme))
		return
	}
	s.files.providers[handle] = content_source_create(s, handle, scheme, true)
}

// ---- workspace.fs. The host reads and writes the disk itself; the other schemes of the editor come here, and the trash.

@(private = "file")
Pending_Operation :: struct($T: typeid) {
	window:  int,
	reply:   x.Reply,
	convert: proc(value: T) -> x.Rpc_Value,
	keys:    [2]string, // in Files.own; owned
}

// Like `answer`, with the errors that extensions compare: `FileSystemError.FileNotFound`.
@(private = "file")
finish :: proc(s: ^Service, call: ^x.Call, p: ^base.Promise($T), convert: proc(value: T) -> x.Rpc_Value = nil, resources: ..base.Uri) {
	o := wb.sh_new(Pending_Operation(T))
	o^ = {window = s.w.id, reply = x.call_defer(call), convert = convert}
	for r, i in resources {
		o.keys[i] = uri_key(r, heap())
		if o.keys[i] not_in s.files.own do s.files.own[wb.sh_clone(o.keys[i])] = 0
		s.files.own[o.keys[i]] += 1
	}
	_ = wb.sh_then(p, o, proc(data: rawptr, value: T, err: base.Error) {
		o := (^Pending_Operation(T))(data)
		if err != nil do x.reply_error(o.reply, error_message(err), file_error_name(err))
		else do x.reply_value(o.reply, o.convert(value) if o.convert != nil else {})
	}, proc(data: rawptr) {
		o := (^Pending_Operation(T))(data)
		s := service_in(o.window)
		for key in o.keys do if key != "" {
			if s != nil && key in s.files.own {
				s.files.own[key] -= 1
				if s.files.own[key] <= 0 {
					owned, _ := delete_key(&s.files.own, key)
					wb.sh_drop(owned)
				}
			}
			wb.sh_drop(key)
		}
		x.reply_failure(o.reply, base.cancellation_error())
		free(o, heap())
	})
	base.promise_release(p)
}

@(private = "file")
file_error_name :: proc(err: base.Error) -> string {
	#partial switch platform.to_file_operation_result(err) {
	case .File_Not_Found: return "FileNotFound"
	case .File_Is_Directory: return "FileIsADirectory"
	case .File_Not_Directory: return "FileNotADirectory"
	case .File_Permission_Denied, .File_Write_Locked: return "NoPermissions"
	case .File_Move_Conflict: return "FileExists"
	}
	return "Unknown"
}

@(private = "file")
file_type :: proc(f: platform.File_Stat) -> int {
	type := 1 if f.is_file else 2 if f.is_directory else 0
	return type + 64 if f.is_symbolic_link else type
}

@(private = "file")
resource_arg :: proc(call: ^x.Call, index: int) -> (uri: base.Uri, ok: bool) {
	uri, ok = x.uri_of(x.call_json(call, index))
	if !ok do x.call_error(call, "Invalid uri")
	return
}

@(private = "file")
stat :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	finish(s, call, platform.file_service_stat(s.w.services.files, uri), proc(f: platform.File_Stat) -> x.Rpc_Value {
		return x.rpc_json(x.js_object({"ctime", f64(f.ctime)}, {"mtime", f64(f.mtime)}, {"size", f64(f.size)}, {"type", num(file_type(f))}, {"permissions", num(1) if f.readonly else nil}))
	})
}

@(private = "file")
readdir :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	finish(s, call, platform.file_service_resolve(s.w.services.files, uri), proc(f: platform.File_Stat) -> x.Rpc_Value {
		list := x.js_array()
		for child in f.children do append(&list.(^base.Js_Array).items, x.js_array(child.name, num(file_type(child))))
		return x.rpc_json(list)
	})
}

@(private = "file")
read_file :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	finish(s, call, platform.file_service_read_file(s.w.services.files, uri), proc(f: platform.File_Content) -> x.Rpc_Value {return x.rpc_bytes(f.value)})
}

@(private = "file")
write_file :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	finish(s, call, platform.file_service_write_file(s.w.services.files, uri, x.call_arg(call, 1).bytes), nil, uri)
}

@(private = "file")
rename :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	from, ok := resource_arg(call, 0)
	if !ok do return
	to, valid := resource_arg(call, 1)
	if !valid do return
	finish(s, call, platform.file_service_move(s.w.services.files, from, to, x.js_bool(x.call_json(call, 2), "overwrite")), nil, from, to)
}

@(private = "file")
copy_file :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	from, ok := resource_arg(call, 0)
	if !ok do return
	to, valid := resource_arg(call, 1)
	if !valid do return
	finish(s, call, platform.file_service_copy(s.w.services.files, from, to, x.js_bool(x.call_json(call, 2), "overwrite")), nil, from, to)
}

@(private = "file")
mkdir :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	finish(s, call, platform.file_service_create_folder(s.w.services.files, uri), nil, uri)
}

@(private = "file")
delete_file :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := resource_arg(call, 0)
	if !ok do return
	o := x.call_json(call, 1)
	finish(s, call, platform.file_service_delete(s.w.services.files, uri, {recursive = x.js_bool(o, "recursive"), use_trash = x.js_bool(o, "useTrash")}), nil, uri)
}
