// Ported from vscode/src/vs/workbench/api/browser/mainThreadStorage.ts and
// vscode/src/vs/platform/extensionManagement/common/extensionStorage.ts (MIT)
// The states of extensions (`globalState`, `workspaceState`): JSON under the id of the extension.
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private, rodata)
storage_methods := [?]x.Method {
	{"$initializeExtensionStorage", initialize_storage},
	{"$setValue", set_value},
	{"$registerExtensionStorageKeysToSync", proc(_: rawptr, _: ^x.Call) {}}, // nothing syncs
}

@(private = "file")
LARGE_STATE :: 512 * 1024

@(private)
storage_connect :: proc(s: ^Service) {
	base.store_add(&s.connection, platform.storage_service_on_did_change_value(s.w.services.storage, .Profile, "", s, proc(data: rawptr, e: platform.Storage_Value_Change_Event) {
		s := (^Service)(data)
		if e.key not_in s.storage do return
		if text, ok := platform.storage_service_get(s.w.services.storage, e.key, .Profile); ok do notify(s, .Ext_Storage, "$acceptValue", true, e.key, text)
	}))
}

@(private = "file")
initialize_storage :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	shared, id := x.call_bool(call, 0), x.call_text(call, 1)
	if shared && id not_in s.storage do s.storage[wb.sh_clone(id)] = true
	text, ok := platform.storage_service_get(s.w.services.storage, id, .Profile if shared else .Workspace)
	if !ok do return
	if len(text) > LARGE_STATE do output_log(s, .Warning, fmt.tprintf("%s keeps %d KB in its %s. Files under 'storageUri' or 'globalStorageUri' are better for that.", id, len(text) / 1024, "globalState" if shared else "workspaceState"))
	x.call_reply(call, x.rpc_json(text))
}

@(private = "file")
set_value :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	scope: platform.Storage_Scope = .Profile if x.call_bool(call, 0) else .Workspace
	id, v := x.call_text(call, 1), x.call_json(call, 2)
	// Upstream shares this space with the settings of the editor too, but an id always has a dot between publisher and name
	if !strings.contains(id, ".") {
		x.call_error(call, "Invalid extension id")
		return
	}
	if v == nil do platform.storage_service_remove(s.w.services.storage, id, scope)
	else do platform.storage_service_store(s.w.services.storage, id, base.js_value_stringify(v, allocator = context.temp_allocator), scope, .Machine)
}
