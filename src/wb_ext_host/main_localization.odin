// Ported from vscode/src/vs/workbench/api/browser/mainThreadLocalization.ts (MIT)
// There are no language packs: English is the only language, so no built-in extension has a bundle. An extension reads its own.
package wb_ext_host

import x "hc:ext_host"
import "hc:platform"

@(private, rodata)
localization_methods := [?]x.Method {
	{"$fetchBuiltInBundleUri", proc(_: rawptr, _: ^x.Call) {}},
	{"$fetchBundleContents", fetch_bundle_contents},
}

@(private = "file")
fetch_bundle_contents :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	if !ok {
		x.call_error(call, "Invalid uri")
		return
	}
	answer(call, platform.file_service_read_file(s.w.services.files, uri), proc(c: platform.File_Content) -> x.Rpc_Value {return x.rpc_json(string(c.value))})
}
