// Ported from vscode/src/vs/workbench/api/browser/mainThreadFileSystemEventService.ts (MIT)
package wb_ext_host

import "hc:base"
import x "hc:ext_host"
import "hc:platform"

@(private, rodata)
file_system_event_methods := [?]x.Method {
	{"$watch", watch},
	{"$unwatch", proc(data: rawptr, call: ^x.Call) {
		_, w := delete_key(&(^Service)(data).files.watches, session(call, 0))
		base.dispose(&w)
	}},
}

@(private = "file")
session :: proc(call: ^x.Call, index: int) -> int {
	// Some are fractions: Math.random()
	return int(transmute(i64)(x.call_json(call, index).(f64) or_else 0))
}

@(private = "file")
uris :: proc(list: []base.Uri) -> base.Js_Value {
	out := x.js_array()
	for u in list do append(&out.(^base.Js_Array).items, x.js_uri(u))
	return out
}

@(private)
file_system_events_connect :: proc(s: ^Service) {
	files := s.w.services.files
	listen(s, &files.on_did_files_change, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		notify((^Service)(data), .Ext_File_System_Event_Service, "$onFileEvent", x.js_object({"created", uris(e.added)}, {"changed", uris(e.updated)}, {"deleted", uris(e.deleted)}))
	})
	// Upstream has an event for what the user did in the explorer. Here all operations of the editor come; without those of extensions, and
	// saving is none.
	listen(s, &files.on_did_run_operation, proc(data: rawptr, e: platform.File_Operation_Event) {
		s := (^Service)(data)
		if e.operation == .Write || uri_key(e.resource) in s.files.own do return
		target := e.resource
		source: base.Js_Value
		if (e.operation == .Move || e.operation == .Copy) && e.target != nil do target, source = e.target.resource, x.js_uri(e.resource)
		notify(s, .Ext_File_System_Event_Service, "$onDidRunFileOperation", num(int(e.operation)), x.js_array(x.js_object({"source", source}, {"target", x.js_uri(target)})))
	})
}

// The arguments: extension, session, resource, options, correlate (never used by the host).
@(private = "file")
watch :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 2))
	if !ok do return
	key := session(call, 1)
	if key in s.files.watches do return
	o := x.call_json(call, 3)
	excludes := x.js_items(o, "excludes")
	options := platform.Watch_Options{recursive = x.js_bool(o, "recursive"), excludes = make([]string, len(excludes), context.temp_allocator)}
	for e, i in excludes do options.excludes[i] = e.(string) or_else ""
	includes := make([dynamic]platform.Watch_Pattern, context.temp_allocator)
	for v in x.js_items(o, "includes") {
		if text, is_text := v.(string); is_text do append(&includes, platform.Watch_Pattern(text))
		else do append(&includes, platform.Watch_Pattern(base.Relative_Pattern{base = x.js_text(v, "base"), pattern = x.js_text(v, "pattern")}))
	}
	options.includes = includes[:]
	s.files.watches[key] = platform.file_service_watch(s.w.services.files, uri, options)
}
